import 'dart:ffi';
import 'dart:io';

import 'package:ffi/ffi.dart';

import '../tunnel/tunnel_traffic.dart';

/// The Nebula adapter's state and byte counters, read from Windows itself.
/// This works across all tunnel protocols (WireGuard, Xray, Hysteria) that
/// use the "Nebula" network adapter.
///
/// Asked through iphlpapi (GetIfEntry2), not netsh: the counters are read
/// every second or two while connected, and starting netsh.exe that often
/// kept an older PC busy and the app laggy for as long as the VPN was on.
class WindowsNetworkMonitor {
  const WindowsNetworkMonitor();

  /// Xray and Hysteria name their adapter "Nebula", a WireGuard tunnel's
  /// adapter takes the tunnel's name, "nebula". Both are tried: matched on
  /// one alone, a WireGuard tunnel was never this app's own, and two
  /// readings later the tunnel watch took it for replaced by another VPN.
  static const List<String> adapterAliases = <String>['Nebula', 'nebula'];

  /// Reads current rx (bytes in) and tx (bytes out) on the Nebula adapter.
  static Future<TunnelTraffic?> readTraffic() async {
    final _AdapterRow? row = _read();
    return row == null || !row.present
        ? null
        : TunnelTraffic(rxBytes: row.inOctets, txBytes: row.outOctets);
  }

  /// Whether the Nebula adapter is present and connected.
  static Future<bool> isAdapterUp() async => await adapterUp() == true;

  /// The same, with null when Windows could not be asked at all: a question
  /// not asked is not a tunnel gone.
  static Future<bool?> adapterUp() async {
    final _AdapterRow? row = _read();
    return row?.connected;
  }

  static _AdapterRow? _read() {
    if (!Platform.isWindows) {
      return null;
    }
    try {
      return _IpHelper.instance.read(adapterAliases);
    } catch (_) {
      return null;
    }
  }
}

typedef _AdapterRow = ({
  bool present,
  bool connected,
  int inOctets,
  int outOctets,
});

/// The two iphlpapi calls this needs, bound once.
///
/// MIB_IF_ROW2 is read by offset (x64 layout, 1352 bytes): the win32 package
/// this app already carries does not bind it.
final class _IpHelper {
  _IpHelper._(DynamicLibrary lib)
    : _aliasToLuid = lib
          .lookupFunction<
            Uint32 Function(Pointer<Utf16>, Pointer<Uint64>),
            int Function(Pointer<Utf16>, Pointer<Uint64>)
          >('ConvertInterfaceAliasToLuid'),
      _getIfEntry2 = lib
          .lookupFunction<
            Uint32 Function(Pointer<Uint8>),
            int Function(Pointer<Uint8>)
          >('GetIfEntry2');

  static final _IpHelper instance = _IpHelper._(
    DynamicLibrary.open('iphlpapi.dll'),
  );

  static const int _rowSize = 1352;
  static const int _mediaConnectStateAt = 1164;
  static const int _inOctetsAt = 1208;
  static const int _outOctetsAt = 1280;
  static const int _mediaConnected = 1;

  final int Function(Pointer<Utf16>, Pointer<Uint64>) _aliasToLuid;
  final int Function(Pointer<Uint8>) _getIfEntry2;

  _AdapterRow read(List<String> aliases) {
    final Pointer<Uint64> luid = calloc<Uint64>();
    final Pointer<Uint8> row = calloc<Uint8>(_rowSize);
    try {
      for (final String alias in aliases) {
        final Pointer<Utf16> name = alias.toNativeUtf16();
        final int found;
        try {
          found = _aliasToLuid(name, luid);
        } finally {
          calloc.free(name);
        }
        if (found != 0) {
          continue;
        }
        // GetIfEntry2 reads the row's InterfaceLuid, its first field.
        row.cast<Uint64>().value = luid.value;
        if (_getIfEntry2(row) != 0) {
          continue;
        }
        return (
          present: true,
          connected:
              (row + _mediaConnectStateAt).cast<Uint32>().value ==
              _mediaConnected,
          inOctets: (row + _inOctetsAt).cast<Uint64>().value,
          outOctets: (row + _outOctetsAt).cast<Uint64>().value,
        );
      }
      return (present: false, connected: false, inOctets: 0, outOctets: 0);
    } finally {
      calloc
        ..free(luid)
        ..free(row);
    }
  }
}
