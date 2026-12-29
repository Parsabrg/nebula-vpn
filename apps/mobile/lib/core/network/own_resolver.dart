import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../xray/windows_tunnel_config.dart';

/// [config] with the resolver of the network this computer is on where the
/// connection names [ownResolver]. Android's plugin does the same each time
/// it starts the engine, so the address follows the phone's network.
Future<String> withOwnResolver(
  String config, {
  Future<String?> Function() find = networkResolver,
}) async => config.contains(ownResolver)
    ? config.replaceAll(
        ownResolver,
        // Without one, a resolver asked anyway: nothing waits for an address
        // that cannot answer.
        await find() ?? iranFallbackResolvers.first,
      )
    : config;

/// The resolver of the network this computer is on. Asked before a tunnel is
/// up: with one, the files below name the tunnel's.
Future<String?> networkResolver() async {
  try {
    if (Platform.isWindows) {
      return firstResolver(_windowsResolvers());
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

/// The resolvers of the adapter that leads out, the one Windows prefers.
///
/// Asked of iphlpapi (GetAdaptersAddresses), not PowerShell, which took a
/// second of every connect and more than its time on a slow computer. Only an
/// adapter with a gateway counts: a VPN's own has none or 0.0.0.0, and its
/// resolver is not the network's.
String _windowsResolvers() {
  final int Function(int, int, Pointer<Void>, Pointer<Uint8>, Pointer<Uint32>)
  getAdaptersAddresses = DynamicLibrary.open('iphlpapi.dll')
      .lookupFunction<
        Uint32 Function(
          Uint32,
          Uint32,
          Pointer<Void>,
          Pointer<Uint8>,
          Pointer<Uint32>,
        ),
        int Function(int, int, Pointer<Void>, Pointer<Uint8>, Pointer<Uint32>)
      >('GetAdaptersAddresses');
  Pointer<Uint8> at(Pointer<Uint8> record, int offset) =>
      (record + offset).cast<Pointer<Uint8>>().value;
  int number(Pointer<Uint8> record, int offset) =>
      (record + offset).cast<Uint32>().value;

  final Pointer<Uint32> size = calloc<Uint32>()..value = 1 << 18;
  final Pointer<Uint8> all = calloc<Uint8>(size.value);
  try {
    // AF_INET, GAA_FLAG_INCLUDE_GATEWAYS.
    if (getAdaptersAddresses(2, 0x80, nullptr, all, size) != 0) return '';
    // The IPv4 addresses of a list of them. Each: Next at 8, then the
    // sockaddr, whose address is at 4.
    List<String> addresses(Pointer<Uint8> first) => <String>[
      for (Pointer<Uint8> d = first; d != nullptr; d = at(d, 8))
        if (at(d, 16).cast<Uint16>().value == 2)
          (at(d, 16) + 4).asTypedList(4).join('.'),
    ];
    String best = '';
    int? metric;
    // IP_ADAPTER_ADDRESSES on 64-bit: Next at 8, FirstDnsServerAddress at 48,
    // OperStatus at 104 (1 is up), FirstGatewayAddress at 208, Ipv4Metric at
    // 216.
    for (Pointer<Uint8> a = all; a != nullptr; a = at(a, 8)) {
      if (number(a, 104) != 1 ||
          !addresses(at(a, 208)).any((String g) => g != '0.0.0.0')) {
        continue;
      }
      final String resolvers = addresses(at(a, 48))
          .map((String r) => 'nameserver $r')
          .join('\n');
      if (firstResolver(resolvers) != null &&
          (metric == null || number(a, 216) < metric)) {
        best = resolvers;
        metric = number(a, 216);
      }
    }
    return best;
  } finally {
    calloc
      ..free(all)
      ..free(size);
  }
}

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
